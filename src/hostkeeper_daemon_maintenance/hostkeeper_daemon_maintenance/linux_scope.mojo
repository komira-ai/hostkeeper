# =============================================================================
# linux_scope.mojo -- which Linux updates a host reports due.
# =============================================================================
#
# Ports `LinuxScope` of crates/hostkeeper-daemon/src/maintenance_collect.rs (line 38), the value of `hostkeeper daemon
# --maintenance-linux-scope`. It is MOVED from `hostkeeper_daemon/daemon_flags.mojo` unchanged, so the look and the hook name one
# type. The wire enum `hostkeeper_proto.agent_maintenance.LinuxScope` is a different type: import it `as WireScope` where both meet.
#
# Deviations from the Rust:
#   * The Rust `Default` is Security; here it is `LinuxScope(LinuxScope SECURITY)`.
#   * `parse` raises a plain `Error` with clap's text for a word that is not `security` or `all` (exact, lower case).
#   * `write_to` prints Rust's Debug text.
# =============================================================================


struct LinuxScope(Copyable, Equatable, ImplicitlyCopyable, Movable, Writable):
    """Which Linux updates a host reports due (`--maintenance-linux-scope`): `security`, the default, security updates and newer
    kernels; `all`, every update."""

    comptime SECURITY: Int = 0
    """Security updates and newer kernels."""
    comptime ALL: Int = 1
    """Every update."""

    var kind: Int
    """`SECURITY` or `ALL`."""

    def __init__(out self, kind: Int):
        self.kind = kind

    @staticmethod
    def parse(word: String) raises -> Self:
        """`security` or `all`, as clap's `ValueEnum` takes them (exact, in lower case); any other word is refused."""
        if word == "security":
            return Self(Self.SECURITY)
        if word == "all":
            return Self(Self.ALL)
        raise Error("invalid value '" + word + "' for the maintenance linux scope: security or all")

    def __eq__(self, other: Self) -> Bool:
        return self.kind == other.kind

    def __ne__(self, other: Self) -> Bool:
        return self.kind != other.kind

    def write_to(self, mut writer: Some[Writer]):
        """Rust's Debug text: `Security` or `All`."""
        if self.kind == Self.ALL:
            writer.write("All")
        else:
            writer.write("Security")
