# =============================================================================
# real_packages.mojo -- the real package store: the fetch of a `macos-pkg` entry's `.pkg` by its pin behind the `Packages` port.
# =============================================================================
#
# The port of crates/hostkeeper-daemon/src/real_packages.rs. A `macos-pkg` entry carries no attestation, and its `.pkg` is not
# unpacked here: `RealPackages.pinned` fetches it from the entry's locations and the host's mirrors, through the host's stores
# (`hostkeeper_package.stores`; a host without the file has none), by its pin alone (`hostkeeper_package.entry.fetch_pinned`) into
# a staging file of the service's package directory, removed when the file is dropped, and the `macos-pkg` installer's `stage`
# checks its signature. Each store that gave other bytes is logged as `store_digest_mismatch`. It sweeps nothing: it runs inside a
# stage, whose staging directory the daemon's start sweeps.
#
# Every failure of the fetch reaches the daemon as one `PackageError.refused` built by `refusal_of`, the one table that maps the
# library's reason token onto a `Refusal`. The outcome and the class are the library's own.
#
# Deviations from the Rust:
#   * The boxed fetchers are type parameters: `F` fetches from the web, `K` from the coordinator's store (`NoFetcher` when the
#     host has none, which `hostkeeper_package` does not define), `C` is the clock, `L` the `Log` the lines go to (standard error
#     as `hostkeeper daemon: {line}` when `with_log` was not called).
#   * The library `Pinned` keeps its file in a `TempFile` handle; this module takes a copy of that handle (the field `_file`, the
#     library has no accessor) into the daemon's `Pinned`, so the file lives until the daemon's `Pinned` and its copies are dropped.
#   * `PACKAGE_TOKENS` is a function (a list cannot be a `comptime`).
# =============================================================================

from hostkeeper_config.daemon import Bounds
from hostkeeper_config.names import ServiceName
from hostkeeper_package.entry import PinnedEnv, fetch_pinned
from hostkeeper_package.entry import Pinned as _Fetched
from hostkeeper_package.failure import (
    FETCH_FAILED,
    NO_SPACE,
    NO_STORE,
    PACKAGE_DIGEST_MISMATCH,
    STORE_DIGEST_MISMATCH,
    PackageFailure,
)
from hostkeeper_package.ports import Fetcher, Got, Limit, NetError, Sink, Url
from hostkeeper_package.stores import Stores
from hostkeeper_proto.release import Target
from hostkeeper_steps.clock import StepClock

from hostkeeper_daemon._sys import write_stderr
from hostkeeper_daemon.alerts import Log
from hostkeeper_daemon.packages import PackageError, PackageRefusal, Packages, Pinned
from hostkeeper_daemon.refusal import Refusal


struct TokenRow(Copyable, Movable):
    """The library token of a fetch, and the refusal it is reported as."""

    var token: String
    var refusal: Refusal

    def __init__(out self, token: String, refusal: Refusal):
        self.token = token.copy()
        self.refusal = refusal


def PACKAGE_TOKENS() -> List[TokenRow]:
    """The library tokens of a fetch the daemon knows, each with its refusal; any other token is `PACKAGE_FAILED`."""
    var out = List[TokenRow]()
    out.append(TokenRow(PACKAGE_DIGEST_MISMATCH, Refusal.DIGEST_MISMATCH))
    out.append(TokenRow(FETCH_FAILED, Refusal.FETCH_FAILED))
    out.append(TokenRow(NO_SPACE, Refusal.NO_SPACE))
    out.append(TokenRow(NO_STORE, Refusal.NO_STORE))
    out.append(TokenRow(STORE_DIGEST_MISMATCH, Refusal.STORE_DIGEST_MISMATCH))
    return out^


def refusal_of(failed: PackageFailure) -> PackageRefusal:
    """The one mapping of a failure of the fetch onto the daemon's closed set: the refusal from the library's reason token
    (`package_failed` for a token the library added since), the outcome and the class from the library."""
    var refusal = Refusal.PACKAGE_FAILED
    var rows = PACKAGE_TOKENS()
    for i in range(len(rows)):
        if rows[i].token == failed.reason:
            refusal = rows[i].refusal
            break
    return PackageRefusal(refusal, failed.outcome, failed.class_, String(failed))


struct NoFetcher(Fetcher, Copyable, Deinitable, Movable):
    """The fetcher of a store the host has none of (the `coordinator` store without a link): every call fails to connect, and
    the sink is never touched."""

    def __init__(out self):
        pass

    def get[S: Sink](self, url: Url, mut sink: S, limit: Limit) raises NetError -> Got:
        raise NetError.connect()


struct RealPackages[F: Fetcher, K: Fetcher, C: StepClock, L: Log & Deinitable](Packages, Copyable, Movable):
    """Fetches an entry's artifact by its pin with the real library."""

    var env: PinnedEnv[Self.F, Self.K, Self.C]
    var log: Optional[Self.L]
    """Where a `store_digest_mismatch` line goes; `None` is standard error."""

    def __init__(
        out self,
        var fetcher: Self.F,
        var clock: Self.C,
        var bounds: Bounds,
        var stores: Stores,
        packages_root: String,
    ):
        """A store over the packages directory `packages_root`, which exists, resolving the locations of an entry through
        `stores`, the host's `stores.toml`, within the `bounds` of the daemon config."""
        self.env = PinnedEnv[Self.F, Self.K, Self.C](
            fetcher^, Optional[Self.K](), clock^, bounds^, stores^, packages_root
        )
        self.log = None

    def with_coordinator(var self, var fetcher: Self.K) -> Self:
        """The same store, asking the locations of the `coordinator` store through `fetcher`; without it such a location is
        `no_store`."""
        self.env.coordinator = Optional[Self.K](fetcher^)
        return self^

    def with_log(var self, var log: Self.L) -> Self:
        """The same store, writing its log lines (a `store_digest_mismatch` for each store that gave other bytes than an entry
        names) through `log`; they go to standard error otherwise."""
        self.log = Optional[Self.L](log^)
        return self^

    def _say(self, line: String):
        if self.log:
            self.log.value().line(line)
        else:
            write_stderr("hostkeeper daemon: " + line + "\n")

    def pinned(self, service: ServiceName, entry: Target) raises PackageError -> Pinned:
        var fetched: _Fetched
        try:
            fetched = fetch_pinned(self.env, service, entry)
        except failed:
            raise PackageError.refused(refusal_of(failed))
        for i in range(len(fetched.other_bytes)):
            self._say(
                STORE_DIGEST_MISMATCH
                + ": the store "
                + fetched.other_bytes[i]
                + " gave other bytes than the entry names for "
                + service.as_str()
            )
        return Pinned(fetched.path(), fetched._file.copy())
