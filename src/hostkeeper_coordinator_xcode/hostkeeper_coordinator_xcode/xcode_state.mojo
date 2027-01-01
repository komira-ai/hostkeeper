# =============================================================================
# xcode_state.mojo -- what the coordinator has of Xcode: the list's address, the list it read last and its Xcode store.
# =============================================================================
#
# Ports `Xcode` of crates/hostkeeper-coordinator/src/xcode_feed.rs and its builders on the `Coordinator` (`with_xcode_feed`,
# `with_known_xcode_releases`, `with_xcode_held`, `with_xcode_store`, `reads_xcode_feed`). `release_waiting` is the release the
# alert `xcode_release_waiting` names now: the newest release of the list kept when the Xcode store holds none as new.
#
# Differences from the Rust:
# - `Xcode` is generic over the list's keeper (`K`), the held ids' source (`H`) and the file calls of the store (`F`), where the
#   Rust holds trait objects. The coordinator holds no `Xcode` of its own here: each call takes it next to the `Core`, as the
#   fleet's calls take their `Seams`.
# - The Rust `with_xcode_store` makes the store the `held` of the coordinator as well as its `store`. The store cannot be in two
#   fields, so with a store `release_waiting` asks the store (`XcodeStore.held_releases`) and `held` is the source of a
#   coordinator with none (`NoXcodeStore`, or a fake a test gives).
# - `with_xcode_dir` (it opens the store on the clock of the ops store) is the `open` of `XcodeStore` and `with_store`; the flag that names
#   the directory is step H14's.
# =============================================================================

from log import ArgStr, Field, warn

from hostkeeper_config import debug_str
from hostkeeper_coordinator_xcode.xcode_feed import FeedUrl, waiting
from hostkeeper_coordinator_xcode.xcode_fs import StoreFs
from hostkeeper_coordinator_xcode.xcode_known import KnownError, KnownReleases, XcodeHeld
from hostkeeper_coordinator_xcode.xcode_store import XcodeStore
from hostkeeper_coordinator_xcode.xcode_version import XcodeId, XcodeRelease


struct Xcode[K: KnownReleases, H: XcodeHeld, F: StoreFs](Movable, Writable):
    """What the coordinator has of Xcode: the list's address (none: the job is off), the list it read last, and its Xcode
    store."""

    var feed: Optional[FeedUrl]
    """`--xcode-feed-url`; none when it is empty."""
    var known: Self.K
    """The list read last."""
    var held: Self.H
    """What the Xcode store holds, for a coordinator with no store."""
    var store: Optional[XcodeStore[Self.F]]
    """The Xcode store of `--xcode-dir`; none without the flag, when the store's routes are not served."""

    def __init__(out self, var known: Self.K, var held: Self.H):
        """An Xcode with no feed and no store, keeping the list in `known` and asking `held` what is held."""
        self.feed = Optional[FeedUrl]()
        self.known = known^
        self.held = held^
        self.store = Optional[XcodeStore[Self.F]]()

    def with_feed(var self, var feed: Optional[FeedUrl]) -> Self:
        """The same Xcode reading the list at `feed` once a day (`--xcode-feed-url`); none: the job `xcode-feed` is off."""
        self.feed = feed^
        return self^

    def with_store(var self, var store: XcodeStore[Self.F]) -> Self:
        """The same Xcode keeping archives in `store` (`--xcode-dir`): it serves the store's routes, and the store says which
        releases it holds."""
        self.store = Optional[XcodeStore[Self.F]](store^)
        return self^

    def reads_feed(self) -> Bool:
        """Whether the job `xcode-feed` runs: `--xcode-feed-url` is not empty."""
        return Bool(self.feed)

    def _held(mut self) raises KnownError -> List[XcodeId]:
        """The releases held: the store's when there is one, else `held`'s."""
        if self.store:
            return self.store.value().held_releases()
        return self.held.held_releases()

    def release_waiting(mut self) -> Optional[XcodeRelease]:
        """The release the alert `xcode_release_waiting` names now (`waiting`), of the list kept and what the store holds; none
        when either cannot be read, which is logged."""
        var known: List[XcodeRelease]
        try:
            known = self.known.known()
        except why:
            warn["the list of Xcode releases could not be read", "hostkeeper_coordinator_xcode.xcode_state"](
                Field("why", ArgStr(String(why)))
            )
            return Optional[XcodeRelease]()
        var held: List[XcodeId]
        try:
            held = self._held()
        except why:
            warn["the Xcode store could not be read", "hostkeeper_coordinator_xcode.xcode_state"](
                Field("why", ArgStr(String(why)))
            )
            return Optional[XcodeRelease]()
        return waiting(known, held)

    def write_to(self, mut writer: Some[Writer]):
        """Its address and nothing of the stores, as the Rust's `Debug` shows it."""
        writer.write("Xcode { feed: ")
        if self.feed:
            writer.write("Some(FeedUrl { base: ", debug_str(self.feed.value().base()), ", file: ")
            writer.write(debug_str(self.feed.value().file()), " })")
        else:
            writer.write("None")
        writer.write(", .. }")
