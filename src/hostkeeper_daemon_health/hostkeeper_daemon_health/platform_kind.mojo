# =============================================================================
# platform_kind.mojo -- which service manager the host runs.
# =============================================================================
#
# The port of `PlatformKind` of crates/hostkeeper-launchd/src/platform.rs (there is no `hostkeeper_launchd` package yet). It
# is here, the package below `hostkeeper_daemon`, because the health readers choose their sources by it as the daemon chooses
# its adapters; `hostkeeper_daemon.platform` imports it.
#
# Deviations from the Rust: an enum is a struct with a `kind`, and `write_to` prints Rust's Debug text (`Linux`, `Openrc`,
# `Macos`).
# =============================================================================


struct PlatformKind(Equatable, ImplicitlyCopyable, Movable, Writable):
    """Which service manager the host runs."""

    comptime LINUX = PlatformKind(0)
    """Linux under systemd."""
    comptime OPENRC = PlatformKind(1)
    """Linux under OpenRC (Alpine)."""
    comptime MACOS = PlatformKind(2)
    """A Mac under launchd."""

    var kind: Int

    def __init__(out self, kind: Int):
        self.kind = kind

    def __eq__(self, other: Self) -> Bool:
        return self.kind == other.kind

    def __ne__(self, other: Self) -> Bool:
        return self.kind != other.kind

    def write_to(self, mut writer: Some[Writer]):
        """Rust's Debug text: `Linux`, `Openrc` or `Macos`."""
        if self.kind == 0:
            writer.write("Linux")
        elif self.kind == 1:
            writer.write("Openrc")
        else:
            writer.write("Macos")
