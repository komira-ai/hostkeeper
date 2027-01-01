# =============================================================================
# config_maintenance.mojo -- the value of `--macos-update-via`, the way a Mac's macOS update is applied.
# =============================================================================
#
# Ports the value parser of crates/hostkeeper-coordinator/src/config_maintenance.rs (docs/design/maintenance-updates.md,
# section 5.5.2). The design names two ways: `daemon`, the Mac's own daemon installing the update, and `apple-business`, Apple
# Business's device management installing it after the drain. Apple Business offers no call that installs an update on one Mac, so
# the second is not built: this build takes `daemon` alone, and refuses `apple-business` at start, saying why, as it refuses any
# other value.
#
# Not here (step H14's): the flag's registration (`--macos-update-via`, its value name `WAY`, its default `DEFAULT_VIA`) and
# clap's report of a refusal, which names the flag and the value.
# =============================================================================

comptime APPLE_BUSINESS: StaticString = "apple-business"
"""The value of `--macos-update-via` the design names and this build does not take."""

comptime DEFAULT_VIA: StaticString = "daemon"
"""The value of `--macos-update-via` when the flag is not given."""


struct MacosUpdateVia(Copyable, Equatable, ImplicitlyCopyable, Movable):
    """The way a Mac's macOS update of a maintenance run is applied; the default is the only one there is."""

    var _way: Int

    comptime DAEMON = MacosUpdateVia(0)
    """The Mac's daemon installs the update itself, with its update account."""

    def __init__(out self):
        """The default way: the daemon."""
        self._way = 0

    def __init__(out self, way: Int):
        self._way = way

    def __eq__(self, other: Self) -> Bool:
        return self._way == other._way

    def __ne__(self, other: Self) -> Bool:
        return self._way != other._way


struct UpdateViaRefused(Copyable, Equatable, Movable, Writable):
    """Why a value of `--macos-update-via` is refused: the text the parser says."""

    var why: String

    def __init__(out self, var why: String):
        self.why = why^

    def __eq__(self, other: Self) -> Bool:
        return self.why == other.why

    def __ne__(self, other: Self) -> Bool:
        return self.why != other.why

    def write_to(self, mut writer: Some[Writer]):
        writer.write(self.why)


def update_via(text: String) raises UpdateViaRefused -> MacosUpdateVia:
    """`text` of `--macos-update-via`: `daemon`, and nothing else."""
    if text == String(DEFAULT_VIA):
        return MacosUpdateVia.DAEMON
    if text == String(APPLE_BUSINESS):
        raise UpdateViaRefused(
            "apple-business is not built: Apple Business offers no call that installs an update on one Mac; only daemon is taken"
        )
    raise UpdateViaRefused("only daemon is taken")
