# =============================================================================
# xcode_known.mojo -- the list of Xcode releases the coordinator read last, and the releases its Xcode store holds.
# =============================================================================
#
# Ports `KnownReleases`, `MemoryReleases`, `XcodeHeld` and `NoXcodeStore` of crates/hostkeeper-coordinator/src/xcode_feed.rs. The
# list the job `xcode-feed` reads is kept whole by each read that succeeds (`KnownReleases.keep`) and is read by every
# observation of the alerts (`known`); what the Xcode store holds is asked of an `XcodeHeld` (`XcodeStore` is one, in
# xcode_store.mojo; a coordinator with no store holds none).
#
# Differences from the Rust: a trait method that reads or writes answers `KnownError`, where the Rust answers a `String`; the
# methods take `mut self`, where the Rust's take `&self` over a lock: no thread shares a value here. `MemoryReleases` has no lock
# to be poisoned, so the Rust's poisoned-lock case has no counterpart.
#
# Not here: the list in a database (`PgReleases`, xcode_rows.mojo).
# =============================================================================

from hostkeeper_coordinator_xcode.xcode_version import XcodeId, XcodeRelease


struct KnownError(Copyable, Equatable, Movable, Writable):
    """Why the list of releases, or the Xcode store, could not be read or written: the reason, as text."""

    var why: String
    """What went wrong."""

    def __init__(out self, why: String):
        self.why = why.copy()

    def __eq__(self, other: Self) -> Bool:
        return self.why == other.why

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        writer.write(self.why)


trait KnownReleases(Deinitable, Movable):
    """The list of releases the coordinator read last: replaced whole by each read that succeeds, read by every observation of
    the alerts."""

    def keep(mut self, releases: List[XcodeRelease]) raises KnownError:
        """Replaces the list with `releases`. Raises `KnownError` when it could not be written: the list kept before stands."""
        ...

    def known(mut self) raises KnownError -> List[XcodeRelease]:
        """The list: empty before the first read that succeeded. Raises `KnownError` when it could not be read."""
        ...


struct MemoryReleases(Copyable, KnownReleases, Movable):
    """The list in this process alone: a coordinator with no store of it (a test's)."""

    var releases: List[XcodeRelease]
    """What `keep` was given last."""

    def __init__(out self):
        self.releases = List[XcodeRelease]()

    def keep(mut self, releases: List[XcodeRelease]) raises KnownError:
        self.releases = releases.copy()

    def known(mut self) raises KnownError -> List[XcodeRelease]:
        return self.releases.copy()


trait XcodeHeld(Deinitable, Movable):
    """The releases the coordinator's Xcode store holds."""

    def held_releases(mut self) raises KnownError -> List[XcodeId]:
        """Each Xcode the store holds. Raises `KnownError` when the store could not be read."""
        ...


struct NoXcodeStore(Copyable, Movable, XcodeHeld):
    """The Xcode store of a coordinator that has none: it holds no release."""

    def __init__(out self):
        pass

    def held_releases(mut self) raises KnownError -> List[XcodeId]:
        return List[XcodeId]()
